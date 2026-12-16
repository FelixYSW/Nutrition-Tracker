import SwiftUI
import SwiftData

/// The Foods tab: the page around the list of foods eaten before.
struct FoodsView: View {
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: AppTheme.pageSpacing) {
                    PageHeader(title: "Foods")
                    FoodDatabaseView()
                }
                .appPageContent()
            }
            .appPageSurface()
            // The title is drawn in the page, like every tab.
            .toolbar(.hidden, for: .navigationBar)
            .keyboardDismissControls()
        }
    }
}

/// Every food the user has logged before, searchable, with its figures and
/// history, and a one-tap way to log it again. Built from the food log; there
/// is no second copy to keep in step.
struct FoodDatabaseView: View {
    @Query(sort: \FoodEntry.consumedAt, order: .reverse) private var entries: [FoodEntry]

    @State private var ownQuery = ""
    @State private var order: FoodLibrarySort = .recent
    @State private var selected: FoodRecord?
    /// The list on screen, built only when the log, the search or the sort
    /// changes - not on every redraw: grouping and sorting every food ever
    /// logged was slow enough to stall sheets closing on this page.
    private struct ListKey: Equatable {
        let log: Int
        let query: String
        let order: FoodLibrarySort
    }
    @State private var cachedList: [FoodRecord] = []
    @State private var cachedKey: ListKey?
    @State private var allRecords: [FoodRecord] = []
    @State private var allRecordsLog: Int?

    private var query: String { ownQuery }

    private var listKey: ListKey {
        ListKey(log: FoodLibrary.signature(of: entries), query: query, order: order)
    }

    private var records: [FoodRecord] {
        let key = listKey
        if key == cachedKey { return cachedList }
        return build(for: key)
    }

    /// Groups the log (only when it changed), then filters and sorts.
    private func build(for key: ListKey) -> [FoodRecord] {
        let grouped = key.log == allRecordsLog ? allRecords : FoodLibrary.records(from: entries)
        return FoodLibrary.sorted(FoodLibrary.filter(grouped, query: key.query), by: key.order)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: AppTheme.pageSpacing) {
            searchField

            Picker("Sort", selection: $order) {
                ForEach(FoodLibrarySort.allCases) { Text($0.displayName).tag($0) }
            }
            .pickerStyle(.segmented)

            let found = records
            if entries.isEmpty {
                EmptyStateView(title: "No foods yet",
                               message: "Foods you log will collect here, so you can check "
                                   + "them again or log them in one tap.",
                               systemImage: "fork.knife")
                    .appCard()
            } else if found.isEmpty {
                EmptyStateView(title: "No match",
                               message: "Nothing you've logged matches \"\(query)\".",
                               systemImage: "magnifyingglass")
                    .appCard()
            } else {
                AppSectionHeading(title: "Your foods", trailing: "\(found.count)")
                // Only the rows on screen are built.
                LazyVStack(spacing: AppTheme.pageSpacing) {
                    ForEach(found) { record in
                        Button {
                            selected = record
                        } label: { row(record) }
                            .buttonStyle(.plain)
                    }
                }
            }
        }
        .onChange(of: listKey, initial: true) { _, key in
            if key.log != allRecordsLog {
                allRecords = FoodLibrary.records(from: entries)
                allRecordsLog = key.log
            }
            cachedList = FoodLibrary.sorted(FoodLibrary.filter(allRecords, query: key.query),
                                            by: key.order)
            cachedKey = key
        }
        .sheet(item: $selected) { record in
            FoodRecordSheet(record: record)
        }
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Search your foods", text: $ownQuery)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
            if !ownQuery.isEmpty {
                Button { ownQuery = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                        .frame(width: AppTheme.minimumTapTarget, height: AppTheme.minimumTapTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, ownQuery.isEmpty ? 14 : 4)
        .frame(minHeight: AppTheme.minimumTapTarget)
        .background(AppTheme.cardBackground, in: Capsule())
    }

    private func row(_ record: FoodRecord) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(record.name)
                    .font(.system(.body, design: .rounded).weight(.semibold))
                    .multilineTextAlignment(.leading)
                Text("Logged \(record.timesLogged)\u{00D7} \u{00B7} last "
                     + AppFormatters.dayAndMonth.string(from: record.lastEaten))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 2) {
                Text("\(AppFormatters.amount(record.latestTotal.calories))")
                    .font(.system(.headline, design: .rounded).weight(.heavy))
                    .monospacedDigit()
                Text("kcal").font(.caption2).foregroundStyle(.secondary)
            }
            Image(systemName: "chevron.right")
                .font(.caption.weight(.bold))
                .foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, minHeight: AppTheme.minimumTapTarget, alignment: .leading)
        .contentShape(Rectangle())
        .appCard()
        .accessibilityElement(children: .combine)
        .accessibilityHint("Shows details and lets you log it again")
    }
}

/// One food's details: what it came to, what's in it, when it was eaten, and
/// buttons to log it again in any amount.
struct FoodRecordSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context

    private enum ActiveSheet: Int, Identifiable {
        case splitPerUnit
        case editEntry

        var id: Int { rawValue }
    }

    let record: FoodRecord
    @State private var quantity: Double
    @State private var justLogged = false
    /// Picked only for a past meal; otherwise it's logged at the moment of
    /// tapping Log.
    @State private var eatenAt: Date?
    @State private var activeSheet: ActiveSheet?
    @State private var wasDeleted = false

    init(record: FoodRecord) {
        self.record = record
        _quantity = State(initialValue: record.latest.quantity)
    }

    private var entry: FoodEntry { record.latest }
    private var previewNutrition: Nutrition { entry.total(forQuantity: quantity) }
    private var isPerSingleCountableUnit: Bool {
        entry.unit.isCountable && entry.servingSize == 1
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                if !wasDeleted && !entry.isDeleted {
                    VStack(alignment: .leading, spacing: AppTheme.pageSpacing) {
                        VStack(alignment: .leading, spacing: 10) {
                            Text(entry.name)
                                .font(.system(.title2, design: .rounded).weight(.heavy))
                            Text(lastTimeSummary)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            NutritionSummaryView(nutrition: entry.total)
                            if record.timesLogged > 1 {
                                Text("Averages \(AppFormatters.amount(record.averageCalories)) kcal "
                                     + "over \(record.timesLogged) times.")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                            if !isPerSingleCountableUnit {
                                Divider().padding(.top, 2)
                                Button {
                                    activeSheet = .splitPerUnit
                                } label: {
                                    Label("Record per piece / unit", systemImage: "square.grid.2x2")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(AppTheme.accent)
                                        .frame(maxWidth: .infinity, minHeight: AppTheme.minimumTapTarget,
                                               alignment: .leading)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityHint("Converts this food to per-piece nutrition so you can log any count later")
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .appCard()

                        if entry.isComposite { ingredientsCard }

                        historyCard

                        logAgainCard
                    }
                    .appPageContent()
                }
            }
            .appPageSurface()
            .keyboardDismissControls()
            .onChange(of: eatenAt) { _, _ in justLogged = false }
            .onChange(of: quantity) { _, _ in justLogged = false }
            .navigationTitle("Food details")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Edit") { activeSheet = .editEntry }
                        .disabled(wasDeleted || entry.isDeleted)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .sheet(item: $activeSheet) { sheet in
                switch sheet {
                case .splitPerUnit:
                    SplitFoodPerUnitSheet(entry: entry) { newCount in
                        quantity = newCount
                        justLogged = false
                    }
                case .editEntry:
                    EditEntrySheet(draft: FoodEntryDraft(entry: entry)) {
                        wasDeleted = true
                        dismiss()
                    }
                }
            }
            .onChange(of: activeSheet) { oldValue, newValue in
                if oldValue == .editEntry, newValue == nil {
                    if wasDeleted || entry.isDeleted || context.fetchEntry(id: entry.id) == nil {
                        wasDeleted = true
                        dismiss()
                    } else {
                        quantity = entry.quantity
                    }
                }
            }
        }
    }

    private var lastTimeSummary: String {
        var text = "Last time: \(AppFormatters.quantity(entry.quantity, unit: entry.unit)) "
            + "\(entry.unit.shortLabel)"
        if isPerSingleCountableUnit {
            text += " (\(AppFormatters.amount(entry.nutritionForOneServing.calories)) kcal / \(entry.unit.shortLabel))"
        }
        text += " \u{00B7} \(AppFormatters.dayTitle.string(from: entry.consumedAt))"
        return text
    }

    private var ingredientsCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            AppSectionHeading(title: isPerSingleCountableUnit
                              ? "Per 1 \(entry.unit.shortLabel)"
                              : "What's in it")
            ForEach(entry.orderedIngredients) { item in
                HStack {
                    Text(item.name).font(.subheadline)
                    Spacer()
                    Text("\(AppFormatters.quantity(item.quantity, unit: item.unit)) "
                         + "\(item.unit.shortLabel) \u{00B7} "
                         + "\(AppFormatters.amount(item.total.calories)) kcal")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .appCard()
    }

    private var historyCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            AppSectionHeading(title: "History", trailing: "\(record.timesLogged)\u{00D7}")
            ForEach(record.entries.prefix(8)) { past in
                HStack {
                    Text(AppFormatters.dayTitle.string(from: past.consumedAt))
                        .font(.subheadline)
                    Spacer()
                    Text("\(AppFormatters.quantity(past.quantity, unit: past.unit)) "
                         + "\(past.unit.shortLabel) \u{00B7} "
                         + "\(AppFormatters.amount(past.total.calories)) kcal")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
            if record.entries.count > 8 {
                Text("and \(record.entries.count - 8) earlier")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .appCard()
    }

    private var logAgainCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            PortionAmountPicker(quantity: $quantity,
                                baseQuantity: entry.quantity,
                                servingSize: entry.servingSize,
                                unit: entry.unit,
                                caloriesPerServing: entry.nutritionForOneServing.calories)
            if abs(quantity - entry.quantity) > 0.001 {
                NutritionSummaryView(nutrition: previewNutrition)
            }
            EatenAtRow(time: $eatenAt)
            Button {
                logAgain()
            } label: {
                let amount = "\(AppFormatters.quantity(quantity, unit: entry.unit)) \(entry.unit.shortLabel)"
                let calories = "\(AppFormatters.amount(previewNutrition.calories)) kcal"
                Label(justLogged ? "Logged" : "Log \(amount) \u{00B7} \(calories)",
                      systemImage: justLogged ? "checkmark" : "plus")
            }
            .buttonStyle(.appPrimary)
            .disabled(justLogged || quantity <= 0)
        }
        .appCard()
    }

    /// A copy of the entry at the chosen time with the chosen amount in its
    /// own unit. The ingredients and per-serving figures stay intact.
    private func logAgain() {
        guard quantity > 0 else { return }
        var draft = FoodEntryDraft(entry: entry).repeated(at: eatenAt ?? .now, quantity: quantity)
        // A copy of a food, not something the assistant did.
        draft.source = entry.source
        context.insert(draft.makeEntry())
        try? context.save()
        Haptics.success()
        justLogged = true
    }
}

/// Converts a previously lumped entry (e.g. `"Soda crackers (4 pieces)"`, 15 g)
/// into per-1-unit nutrition (`1 pc` × `4 pc`), keeping the exact same total.
private struct SplitFoodPerUnitSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context

    let entry: FoodEntry
    let onSaved: (Double) -> Void

    @State private var name: String
    @State private var count: Double
    @State private var unit: ServingUnit

    private static let countableUnits: [ServingUnit] = [
        .piece, .scoop, .tablespoon, .teaspoon, .serving
    ]

    init(entry: FoodEntry, onSaved: @escaping (Double) -> Void) {
        self.entry = entry
        self.onSaved = onSaved
        if let inferred = FoodEntryDraft.inferredCountAndCleanName(from: entry.name) {
            _name = State(initialValue: inferred.cleanName)
            _count = State(initialValue: inferred.count)
            _unit = State(initialValue: inferred.unit)
        } else {
            _name = State(initialValue: entry.name)
            _count = State(initialValue: 2)
            _unit = State(initialValue: .piece)
        }
    }

    private var perUnitNutrition: Nutrition {
        guard count > 0 else { return .zero }
        return entry.total * (1 / count)
    }

    private var canSave: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && count > 0
    }

    var body: some View {
        NavigationStack {
            Form {
                Group {
                    Section {
                        TextField("Food name", text: $name)
                            .font(.system(.body, design: .rounded).weight(.semibold))
                            .textInputAutocapitalization(.words)
                    } header: {
                        Text("Name")
                    } footer: {
                        Text("Keep the piece count out of the name so all amounts group together.")
                    }

                    Section {
                        HStack(spacing: 8) {
                            Text("How many in last entry")
                            Spacer(minLength: 4)
                            QuantityStepper(quantity: $count, unit: unit) {
                                count = unit.step
                            }
                        }
                        Picker("Unit", selection: $unit) {
                            ForEach(Self.countableUnits) { option in
                                Text(option.displayName).tag(option)
                            }
                        }
                    } header: {
                        Text("Split last entry (\(AppFormatters.quantity(entry.quantity, unit: entry.unit)) \(entry.unit.shortLabel))")
                    }

                    Section {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack(alignment: .firstTextBaseline, spacing: 4) {
                                Text(AppFormatters.amount(perUnitNutrition.calories))
                                    .scaledHeavyNumber(28, relativeTo: .title2)
                                    .monospacedDigit()
                                    .contentTransition(.numericText())
                                Text("kcal per \(unit.shortLabel)")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }
                            NutritionSummaryView(nutrition: perUnitNutrition, showsCalories: false)
                        }
                        .padding(.vertical, 4)
                    } header: {
                        Text("Each 1 \(unit.shortLabel)")
                    } footer: {
                        Text("Saves the entry as \(AppFormatters.quantity(count, unit: unit)) \(unit.shortLabel) "
                             + "(\(AppFormatters.amount(entry.total.calories)) kcal total), so next time "
                             + "you can log 1, 2, 3 or any amount.")
                    }
                }
                .listRowBackground(AppTheme.cardBackground)
            }
            .scrollContentBackground(.hidden)
            .background(AppTheme.background.ignoresSafeArea())
            .keyboardDismissControls()
            .navigationTitle("Record per piece")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                        .disabled(!canSave)
                }
            }
        }
    }

    private func save() {
        guard canSave else { return }
        var draft = FoodEntryDraft(entry: entry)
        draft.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        draft.splitIntoUnits(count: count, unit: unit)
        draft.apply(to: entry, in: context)
        try? context.save()
        Haptics.success()
        onSaved(count)
        dismiss()
    }
}

/// "Eaten: Now" until a time is picked; then the picked date and time, with a
/// Now button to go back. Used wherever a food can be logged for the past.
struct EatenAtRow: View {
    @Binding var time: Date?

    var body: some View {
        HStack(spacing: 8) {
            DatePicker("Eaten", selection: Binding(get: { time ?? .now }, set: { time = $0 }),
                       in: ...Date.now.addingTimeInterval(60 * 60),
                       displayedComponents: [.date, .hourAndMinute])
                .font(.subheadline.weight(.semibold))
            if time != nil {
                Button("Now") {
                    time = nil
                    Haptics.selection()
                }
                .font(.subheadline.weight(.semibold))
                .buttonStyle(.plain)
                .foregroundStyle(AppTheme.accent)
                .frame(minWidth: AppTheme.minimumTapTarget, minHeight: AppTheme.minimumTapTarget)
                .accessibilityHint("Logs it at the current time instead")
            }
        }
    }
}
