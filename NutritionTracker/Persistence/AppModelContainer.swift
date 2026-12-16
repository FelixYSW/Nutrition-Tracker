import Foundation
import SwiftData

/// Owns the SwiftData stack.
///
/// The store lives in the normal app container. It is never deleted or recreated
/// on upgrade - a new build signed over the old install must find the same
/// database (spec section 31). Schema changes go through a versioned migration
/// plan rather than a wipe.
enum AppModelContainer {

    /// Every persisted type: the models of the newest schema version.
    static var models: [any PersistentModel.Type] { AppSchemaV2.models }

    static func makeContainer() -> ModelContainer {
        // The store lives in Application Support, which does not exist yet on a
        // fresh install or a freshly booted simulator. CoreData recovers, but
        // only after logging a "Failed to create file" error, so create it first.
        if let support = FileManager.default.urls(for: .applicationSupportDirectory,
                                                  in: .userDomainMask).first {
            try? FileManager.default.createDirectory(at: support,
                                                     withIntermediateDirectories: true)
        }
        let schema = Schema(models)
        let configuration = ModelConfiguration("NutritionTracker", schema: schema)
        do {
            return try ModelContainer(for: schema,
                                      migrationPlan: AppMigrationPlan.self,
                                      configurations: configuration)
        } catch {
            // Deliberately fatal: continuing with no database would silently
            // drop the user's food log. A crash here is loud and recoverable
            // from a backup, whereas a silent in-memory fallback is not.
            fatalError("Unable to open the nutrition database: \(error)")
        }
    }

    /// In-memory container for tests and SwiftUI previews.
    static func makeInMemoryContainer() -> ModelContainer {
        let schema = Schema(models)
        let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        do {
            return try ModelContainer(for: schema, configurations: configuration)
        } catch {
            fatalError("Unable to create in-memory container: \(error)")
        }
    }
}

// MARK: - Migration

/// Versioned schemas. A new version is appended with a migration stage here,
/// never by resetting the store. Each version lists its own models, so an
/// old version keeps describing the store as it was shipped.
///
/// V1: the first shipping schema. Frozen: do not edit this list.
enum AppSchemaV1: VersionedSchema {
    static var versionIdentifier = Schema.Version(1, 0, 0)

    static var models: [any PersistentModel.Type] {
        [UserProfile.self,
         NutritionTarget.self,
         FoodEntry.self,
         IngredientItem.self,
         BarcodeProductCache.self,
         CorrectionRecord.self,
         AppSettings.self]
    }
}

/// V2: adds `WeightEntry`, the history behind the weight graph.
enum AppSchemaV2: VersionedSchema {
    static var versionIdentifier = Schema.Version(2, 0, 0)

    static var models: [any PersistentModel.Type] {
        AppSchemaV1.models + [WeightEntry.self]
    }
}

enum AppMigrationPlan: SchemaMigrationPlan {
    static var schemas: [any VersionedSchema.Type] {
        [AppSchemaV1.self, AppSchemaV2.self]
    }

    static var stages: [MigrationStage] {
        // A new table and nothing else: SwiftData migrates it automatically.
        [.lightweight(fromVersion: AppSchemaV1.self, toVersion: AppSchemaV2.self)]
    }
}

// MARK: - Singleton accessors

extension ModelContext {

    /// Fetches the single settings row, creating it on first access.
    func loadAppSettings() -> AppSettings {
        let singletonID = AppSettings.singletonID
        let descriptor = FetchDescriptor<AppSettings>(
            predicate: #Predicate { $0.id == singletonID }
        )
        if let existing = try? fetch(descriptor).first {
            return existing
        }
        let created = AppSettings()
        insert(created)
        try? save()
        return created
    }

    func loadUserProfile() -> UserProfile? {
        var descriptor = FetchDescriptor<UserProfile>(
            sortBy: [SortDescriptor(\.createdAt, order: .forward)]
        )
        descriptor.fetchLimit = 1
        return try? fetch(descriptor).first
    }

    func loadNutritionTarget() -> NutritionTarget? {
        var descriptor = FetchDescriptor<NutritionTarget>(
            sortBy: [SortDescriptor(\.updatedAt, order: .reverse)]
        )
        descriptor.fetchLimit = 1
        return try? fetch(descriptor).first
    }

    /// Saves new ranges so they apply from today onwards. Days already over keep
    /// the ranges they were measured against: the first change on a day adds a
    /// new record, and further changes that day update it.
    @discardableResult
    func saveTargetRanges(_ ranges: NutritionTargetRanges, maintenance: Double? = nil,
                          now: Date = .now,
                          calendar: Calendar = LocalDay.calendar()) -> NutritionTarget {
        let latest = loadNutritionTarget()
        // Without a new figure, maintenance carries over from the last record.
        let maintenance = maintenance ?? latest?.maintenanceCalories
        if let latest {
            if latest.ranges == ranges, latest.maintenanceCalories == maintenance { return latest }
            if calendar.isDate(latest.createdAt, inSameDayAs: now) {
                latest.ranges = ranges
                latest.maintenanceCalories = maintenance
                return latest
            }
        }
        let target = NutritionTarget(ranges: ranges)
        target.createdAt = now
        target.updatedAt = now
        target.maintenanceCalories = maintenance
        insert(target)
        return target
    }

    /// Every record of the daily ranges, for looking up the ones in force on
    /// any given day.
    func fetchNutritionTargets() -> [NutritionTarget] {
        (try? fetch(FetchDescriptor<NutritionTarget>())) ?? []
    }

    /// Entries for one local calendar day, filtered in the store rather than in
    /// memory. The bounds are computed in Swift because `#Predicate` cannot call
    /// `Calendar` methods.
    func fetchEntries(on date: Date,
                      calendar: Calendar = .autoupdatingCurrent) -> [FoodEntry] {
        let day = LocalDay.interval(containing: date, calendar: calendar)
        let start = day.start
        let end = day.end
        var descriptor = FetchDescriptor<FoodEntry>(
            predicate: #Predicate { $0.consumedAt >= start && $0.consumedAt < end },
            sortBy: [SortDescriptor(\.consumedAt, order: .reverse)]
        )
        descriptor.relationshipKeyPathsForPrefetching = [\.ingredients]
        return (try? fetch(descriptor)) ?? []
    }

    func fetchEntries(from start: Date, to end: Date) -> [FoodEntry] {
        var descriptor = FetchDescriptor<FoodEntry>(
            predicate: #Predicate { $0.consumedAt >= start && $0.consumedAt < end },
            sortBy: [SortDescriptor(\.consumedAt, order: .forward)]
        )
        descriptor.relationshipKeyPathsForPrefetching = [\.ingredients]
        return (try? fetch(descriptor)) ?? []
    }

    func fetchEntry(id: UUID) -> FoodEntry? {
        let descriptor = FetchDescriptor<FoodEntry>(predicate: #Predicate { $0.id == id })
        return try? fetch(descriptor).first
    }

    func fetchCachedProduct(barcode: String) -> BarcodeProductCache? {
        let descriptor = FetchDescriptor<BarcodeProductCache>(
            predicate: #Predicate { $0.barcode == barcode }
        )
        return try? fetch(descriptor).first
    }
}
