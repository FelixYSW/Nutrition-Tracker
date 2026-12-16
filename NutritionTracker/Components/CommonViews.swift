import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Empty state that always says what happened and what to do next
/// (spec section 33).
struct EmptyStateView: View {
    let title: String
    var message: String?
    var systemImage: String = "fork.knife"
    var actionTitle: String?
    var action: (() -> Void)?

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.largeTitle.weight(.light))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(title)
                .font(.headline)
                .multilineTextAlignment(.center)
            if let message {
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(.appPrimary)
                    .padding(.top, 6)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
        .padding(.horizontal, 16)
    }
}

/// Error state with a retry affordance. Used for network and model failures
/// (spec sections 33, 34).
struct ErrorStateView: View {
    let title: String
    let message: String
    var retryTitle: String = "Try Again"
    var onRetry: (() -> Void)?

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle")
                .font(.largeTitle.weight(.light))
                .foregroundStyle(AppTheme.over)
                .accessibilityHidden(true)
            Text(title)
                .font(.headline)
                .multilineTextAlignment(.center)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            if let onRetry {
                Button(retryTitle, action: onRetry)
                    .buttonStyle(.appSecondary)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 24)
        .padding(.horizontal, 16)
    }
}

/// Staged progress during photo analysis (spec section 28).
struct LoadingAnalysisView: View {
    let stage: AnalysisStage

    var body: some View {
        VStack(spacing: 18) {
            ProgressView(value: stage.fractionComplete)
                .progressViewStyle(.linear)

            VStack(alignment: .leading, spacing: 10) {
                ForEach(AnalysisStage.orderedCases, id: \.self) { candidate in
                    HStack(spacing: 10) {
                        icon(for: candidate)
                            .frame(width: 20)
                        Text(candidate.displayName)
                            .font(.subheadline)
                            .foregroundStyle(candidate.order <= stage.order ? .primary : .secondary)
                        Spacer(minLength: 0)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            EstimateDisclaimer()
        }
        .appCard()
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Analysing photo. \(stage.displayName).")
    }

    @ViewBuilder
    private func icon(for candidate: AnalysisStage) -> some View {
        if candidate.order < stage.order {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(AppTheme.within)
                .accessibilityHidden(true)
        } else if candidate.order == stage.order {
            ProgressView()
                .controlSize(.small)
        } else {
            Image(systemName: "circle")
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
        }
    }
}

/// Numeric text field that tolerates an empty value and refuses to produce
/// NaN or a negative number (spec section 34).
///
/// An empty field reads as zero rather than blocking the user, and the hint
/// makes the unit explicit.
struct NumericEntryField: View {
    let title: String
    @Binding var value: Double
    var unitLabel: String?
    var allowsDecimal: Bool = true
    /// Hidden when the field sits inline after its own label.
    var showsTitle: Bool = true

    @State private var text: String = ""
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if showsTitle {
                Text(title)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 4) {
                TextField("0", text: $text)
                    .keyboardType(allowsDecimal ? .decimalPad : .numberPad)
                    .multilineTextAlignment(.leading)
                    .monospacedDigit()
                    .focused($isFocused)
                    .onChange(of: text) { _, newValue in
                        guard isFocused else { return }
                        value = Self.parse(newValue)
                    }
                if let unitLabel {
                    Text(unitLabel)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(AppTheme.subtleFill,
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .onAppear { syncText() }
        .onChange(of: value) { _, newValue in
            // Only overwrite the field when the change came from elsewhere,
            // otherwise typing "1." would be rewritten mid-entry.
            if !isFocused, Self.parse(text) != newValue { syncText() }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(title)
    }

    private func syncText() {
        guard value != 0 else {
            text = ""
            return
        }
        if allowsDecimal {
            text = AppFormatters.editableDecimal(value)
        } else {
            text = AppFormatters.amount(value)
        }
    }

    static func parse(_ string: String) -> Double {
        let filtered = string.filter { $0.isNumber || $0 == "." || $0 == "," }
        guard !filtered.isEmpty else { return 0 }

        let normalized: String
        let hasDot = filtered.contains(".")
        let hasComma = filtered.contains(",")
        if hasDot && hasComma {
            // Whichever separator appears last is the decimal separator; the
            // earlier one is a thousands grouping separator (e.g. "1,200.5" or "1.200,5").
            let lastDot = filtered.lastIndex(of: ".")!
            let lastComma = filtered.lastIndex(of: ",")!
            if lastComma > lastDot {
                normalized = filtered
                    .replacingOccurrences(of: ".", with: "")
                    .replacingOccurrences(of: ",", with: ".")
            } else {
                normalized = filtered.replacingOccurrences(of: ",", with: "")
            }
        } else if hasComma {
            let parts = filtered.split(separator: ",", omittingEmptySubsequences: false)
            // Treat commas as thousands grouping separators when there are
            // multiple groups or a single "1,200" style 3-digit trailing group.
            let isGrouping = parts.count > 2
                || (parts.count == 2 && parts[1].count == 3 && !parts[0].isEmpty && parts[0].count <= 3)
            normalized = isGrouping
                ? filtered.replacingOccurrences(of: ",", with: "")
                : filtered.replacingOccurrences(of: ",", with: ".")
        } else {
            normalized = filtered
        }

        guard let parsed = Double(normalized), parsed.isFinite, parsed >= 0 else { return 0 }
        return parsed
    }
}

/// Editor for the label values of a food: "per 100 g, it has ...".
///
/// The serving size sits inline in the heading rather than as one more field,
/// because it is what the numbers below refer to - the usual source of
/// confusion. The amount actually eaten is set separately, on the card.
struct NutritionEditor: View {
    @Binding var nutrition: Nutrition
    @Binding var servingSize: Double
    let unit: ServingUnit
    var showsExtendedFields: Bool = false

    @State private var showsMore = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text("Label values per")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                NumericEntryField(title: "Serving size", value: $servingSize,
                                  unitLabel: unit.shortLabel, showsTitle: false)
                    .frame(width: 96)
                Spacer(minLength: 0)
            }

            let columns = [GridItem(.adaptive(minimum: 92), spacing: 8)]
            LazyVGrid(columns: columns, alignment: .leading, spacing: 8) {
                NumericEntryField(title: "Calories", value: $nutrition.calories,
                                  unitLabel: "kcal")
                NumericEntryField(title: "Protein", value: $nutrition.protein, unitLabel: "g")
                NumericEntryField(title: "Carbs", value: $nutrition.carbs, unitLabel: "g")
                NumericEntryField(title: "Fat", value: $nutrition.fat, unitLabel: "g")
                NumericEntryField(title: "Fibre", value: $nutrition.fibre, unitLabel: "g")
                if showsExtendedFields && showsMore {
                    NumericEntryField(title: "Sugar", value: $nutrition.sugar, unitLabel: "g")
                    NumericEntryField(title: "Sodium", value: $nutrition.sodium, unitLabel: "mg")
                }
            }

            if showsExtendedFields {
                Button(showsMore ? "Fewer nutrients" : "Sugar and sodium") {
                    withAnimation(.snappy) { showsMore.toggle() }
                }
                .font(.footnote)
                .buttonStyle(.plain)
                .foregroundStyle(AppTheme.accent)
            }
        }
        // Open automatically if a scanned label already filled them in.
        .onAppear { if nutrition.sugar > 0 || nutrition.sodium > 0 { showsMore = true } }
    }
}

/// A labelled native slider with its current value on the right. On iOS 26 the
/// thumb picks up the system glass look automatically.
struct SliderEntryRow: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    var step: Double = 1
    var unitLabel: String = ""
    var fractionDigits: Int = 0

    private var valueText: String {
        let number = value.formatted(.number.precision(.fractionLength(fractionDigits)))
        return unitLabel.isEmpty ? number : "\(number) \(unitLabel)"
    }

    var body: some View {
        VStack(spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(title)
                    .font(.system(.body, design: .rounded).weight(.semibold))
                Spacer(minLength: 8)
                Text(valueText)
                    .font(.system(.title3, design: .rounded).weight(.heavy))
                    .foregroundStyle(AppTheme.accent)
                    .monospacedDigit()
            }
            .accessibilityHidden(true)

            Slider(value: Binding(
                get: { min(max(value, range.lowerBound), range.upperBound) },
                set: { value = $0 }),
                   in: range,
                   step: step)
                .tint(AppTheme.nativeSlider)
                .accessibilityLabel(title)
                .accessibilityValue(valueText)
        }
    }
}

/// Precise weight picker with +/- 0.1 kg buttons and dual native wheels
/// (whole kg + tenths) so users never overslide a value.
struct WeightPickerRow: View {
    let title: String
    @Binding var value: Double
    var range: ClosedRange<Double> = 30...200
    var unitLabel: String = "kg"
    /// True in focused weigh-in sheets; false in multi-field forms where
    /// tapping the readout expands or collapses the wheels.
    var startsExpanded: Bool = true

    @State private var isExpanded: Bool

    init(title: String, value: Binding<Double>,
         range: ClosedRange<Double> = 30...200,
         unitLabel: String = "kg",
         startsExpanded: Bool = true) {
        self.title = title
        self._value = value
        self.range = range
        self.unitLabel = unitLabel
        self.startsExpanded = startsExpanded
        self._isExpanded = State(initialValue: startsExpanded)
    }

    nonisolated static func clampedTenths(_ value: Double, in range: ClosedRange<Double>) -> Int {
        let lower = Int((range.lowerBound * 10).rounded())
        let upper = Int((range.upperBound * 10).rounded())
        guard value.isFinite else { return lower }
        return min(max(Int((value * 10).rounded()), lower), upper)
    }

    nonisolated static func stepped(_ value: Double, byTenths delta: Int,
                                    in range: ClosedRange<Double>) -> Double {
        let lower = Int((range.lowerBound * 10).rounded())
        let upper = Int((range.upperBound * 10).rounded())
        let next = min(max(clampedTenths(value, in: range) + delta, lower), upper)
        return Double(next) / 10.0
    }

    private var tenths: Int { Self.clampedTenths(value, in: range) }
    private var wholeKg: Int { tenths / 10 }
    private var tenthKg: Int { tenths % 10 }
    private var minWhole: Int { Int(range.lowerBound.rounded(.down)) }
    private var maxWhole: Int { Int(range.upperBound.rounded(.up)) }
    private var minTenths: Int { Int((range.lowerBound * 10).rounded()) }
    private var maxTenths: Int { Int((range.upperBound * 10).rounded()) }

    private var valueText: String {
        let formatted = (Double(tenths) / 10.0)
            .formatted(.number.precision(.fractionLength(1)))
        return unitLabel.isEmpty ? formatted : "\(formatted) \(unitLabel)"
    }

    private var wholeBinding: Binding<Int> {
        Binding(
            get: { wholeKg },
            set: { newWhole in
                let clamped = Self.clampedTenths(Double(newWhole * 10 + tenthKg) / 10.0, in: range)
                value = Double(clamped) / 10.0
            })
    }

    private var tenthBinding: Binding<Int> {
        Binding(
            get: { tenthKg },
            set: { newTenth in
                let clamped = Self.clampedTenths(Double(wholeKg * 10 + newTenth) / 10.0, in: range)
                value = Double(clamped) / 10.0
            })
    }

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                Text(title)
                    .font(.system(.body, design: .rounded).weight(.semibold))
                Spacer(minLength: 4)
                HStack(spacing: 4) {
                    stepButton(symbol: "minus",
                               label: "Decrease \(title) by 0.1 \(unitLabel)",
                               enabled: tenths > minTenths) {
                        value = Self.stepped(value, byTenths: -1, in: range)
                        Haptics.selection()
                    }

                    Button {
                        withAnimation(.snappy) { isExpanded.toggle() }
                        Haptics.selection()
                    } label: {
                        HStack(spacing: 4) {
                            Text(valueText)
                                .font(.system(.headline, design: .rounded).weight(.heavy))
                                .foregroundStyle(AppTheme.accent)
                                .monospacedDigit()
                                .contentTransition(.numericText())
                            if !startsExpanded {
                                Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                                    .font(.caption2.weight(.bold))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.horizontal, 10)
                        .frame(minHeight: 36)
                        .background(AppTheme.cardBackground,
                                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(title)
                    .accessibilityValue(valueText)
                    .accessibilityHint(isExpanded ? "Hides precision wheel" : "Opens precision wheel")

                    stepButton(symbol: "plus",
                               label: "Increase \(title) by 0.1 \(unitLabel)",
                               enabled: tenths < maxTenths) {
                        value = Self.stepped(value, byTenths: 1, in: range)
                        Haptics.selection()
                    }
                }
                .padding(3)
                .background(AppTheme.subtleFill, in: Capsule())
            }

            if isExpanded {
                HStack(spacing: 0) {
                    Picker("\(title) whole", selection: wholeBinding) {
                        ForEach(minWhole...maxWhole, id: \.self) { kg in
                            Text("\(kg)")
                                .font(.system(.title3, design: .rounded).weight(.semibold))
                                .monospacedDigit()
                                .tag(kg)
                        }
                    }
                    .pickerStyle(.wheel)
                    .frame(maxWidth: .infinity)
                    .clipped()
                    .contentShape(Rectangle())

                    Text(".")
                        .font(.system(.title2, design: .rounded).weight(.heavy))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)

                    Picker("\(title) tenths", selection: tenthBinding) {
                        ForEach(0...9, id: \.self) { tenth in
                            Text("\(tenth)")
                                .font(.system(.title3, design: .rounded).weight(.semibold))
                                .monospacedDigit()
                                .tag(tenth)
                        }
                    }
                    .pickerStyle(.wheel)
                    .frame(width: 72)
                    .clipped()
                    .contentShape(Rectangle())

                    if !unitLabel.isEmpty {
                        Text(unitLabel)
                            .font(.system(.body, design: .rounded).weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.leading, 4)
                            .padding(.trailing, 8)
                            .accessibilityHidden(true)
                    }
                }
                .frame(height: 128)
            }
        }
    }

    private func stepButton(symbol: String, label: String,
                            enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.subheadline.weight(.bold))
                .frame(width: 34, height: 36)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .foregroundStyle(enabled ? AppTheme.accent : Color.secondary)
        .accessibilityLabel(label)
    }
}

// MARK: - Keyboard

extension View {
    /// Sliding the page down closes the keyboard. Taps outside a text field
    /// close it too, via `TapToDismissKeyboard` installed once at the root.
    /// There is deliberately no "Done" bar above the keyboard: it slid in and
    /// out with the keyboard and made closing it jumpy.
    func keyboardDismissControls() -> some View {
        self.scrollDismissesKeyboard(.interactively)
    }
}

/// Closes whatever keyboard is open, wherever the focused field is.
@MainActor
func dismissKeyboard() {
    #if canImport(UIKit)
    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder),
                                    to: nil, from: nil, for: nil)
    #endif
}

/// Lets a button opt out of "tap anywhere to close the keyboard", for controls
/// used while typing - like the chat's jump-to-latest button.
@MainActor
enum KeyboardDismissal {
    private static var keepOpenUntil = Date.distantPast

    /// Call from a button's action: this tap won't close the keyboard.
    static func keepOpen() {
        keepOpenUntil = .now.addingTimeInterval(0.4)
    }

    static var isKeepingOpen: Bool { Date.now < keepOpenUntil }
}

#if canImport(UIKit)
/// Closes the keyboard when the user taps anywhere that isn't a text field.
///
/// Installed once as a background of the root view. It adds one tap recogniser
/// to the app's window, which also covers sheets and full-screen covers. The
/// recogniser never cancels touches, so buttons, steppers and menus still work
/// normally. Taps on another text field are ignored, so moving between fields
/// keeps the keyboard up instead of closing and reopening it. The keyboard
/// itself lives in a separate window, so typing is never interrupted.
struct TapToDismissKeyboard: UIViewRepresentable {
    func makeUIView(context: Context) -> InstallerView { InstallerView() }
    func updateUIView(_ uiView: InstallerView, context: Context) {}

    final class InstallerView: UIView, UIGestureRecognizerDelegate {
        private weak var installedWindow: UIWindow?
        private var recogniser: UITapGestureRecognizer?
        /// The recogniser only takes part in touches while a keyboard is up.
        /// Otherwise it sat in on every touch in the app - including the
        /// swipe that closes a sheet - for nothing.
        private var isKeyboardShown = false

        override init(frame: CGRect) {
            super.init(frame: frame)
            // Selector observers are removed by iOS when the view goes away.
            let center = NotificationCenter.default
            center.addObserver(self, selector: #selector(keyboardWillShow),
                               name: UIResponder.keyboardWillShowNotification, object: nil)
            center.addObserver(self, selector: #selector(keyboardWillHide),
                               name: UIResponder.keyboardWillHideNotification, object: nil)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        @objc private func keyboardWillShow() { isKeyboardShown = true }
        @objc private func keyboardWillHide() { isKeyboardShown = false }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window !== installedWindow else { return }
            if let recogniser {
                installedWindow?.removeGestureRecognizer(recogniser)
                self.recogniser = nil
            }
            installedWindow = window
            guard let window else { return }

            let tap = UITapGestureRecognizer(target: self, action: #selector(closeKeyboard))
            tap.cancelsTouchesInView = false
            // Never hold back the end of a touch while deciding if it was a
            // tap: the view under the finger gets it at once.
            tap.delaysTouchesEnded = false
            tap.delegate = self
            window.addGestureRecognizer(tap)
            recogniser = tap
        }

        @objc private func closeKeyboard() {
            // A moment's wait lets a button tapped by this same touch say it
            // keeps the keyboard up (see `KeyboardDismissal.keepOpen`),
            // whichever of the two iOS handles first.
            let window = installedWindow
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                MainActor.assumeIsolated {
                    guard !KeyboardDismissal.isKeepingOpen else { return }
                    window?.endEditing(true)
                }
            }
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldReceive touch: UITouch) -> Bool {
            guard isKeyboardShown else { return false }
            var view = touch.view
            while let current = view {
                if current is UITextField || current is UITextView { return false }
                view = current.superview
            }
            return true
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            true
        }
    }
}
#endif

// MARK: - Text input box

extension View {
    /// Draws a text field as a visible box - fill plus a hairline border - so
    /// it reads as something to type into rather than a plain label.
    /// `fill` lets a field sit on a card or on a tinted row with enough contrast.
    func inputBox(fill: Color = AppTheme.subtleFill) -> some View {
        self
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(fill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color.secondary.opacity(0.25), lineWidth: 1))
    }
}

// MARK: - Training days

/// Strength and cardio days per week. They share one week, so together they
/// can't exceed 7: raising one lowers the other when needed, and the remaining
/// rest days are shown underneath.
///
/// Stored for profile context only - the activity level already covers the
/// calories (spec section 6) - but the numbers should still make sense.
struct TrainingDaysEditor: View {
    @Binding var strengthDays: Int
    @Binding var cardioDays: Int

    static let daysInWeek = 7

    private var restDays: Int { max(0, Self.daysInWeek - strengthDays - cardioDays) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SliderEntryRow(title: "Strength training days per week",
                           value: binding(for: $strengthDays, other: $cardioDays),
                           range: 0...Double(Self.daysInWeek), step: 1)
            SliderEntryRow(title: "Cardio days per week",
                           value: binding(for: $cardioDays, other: $strengthDays),
                           range: 0...Double(Self.daysInWeek), step: 1)
            Text(restDays == 1 ? "1 rest day a week" : "\(restDays) rest days a week")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .onAppear {
            // Earlier versions allowed up to 14 of each; bring old values in line.
            let fixed = Self.normalised(strength: strengthDays, cardio: cardioDays)
            if fixed.strength != strengthDays { strengthDays = fixed.strength }
            if fixed.cardio != cardioDays { cardioDays = fixed.cardio }
        }
    }

    private func binding(for value: Binding<Int>, other: Binding<Int>) -> Binding<Double> {
        Binding(
            get: { Double(min(max(value.wrappedValue, 0), Self.daysInWeek)) },
            set: { newValue in
                let adjusted = Self.adjust(changed: Int(newValue.rounded()), other: other.wrappedValue)
                value.wrappedValue = adjusted.changed
                if adjusted.other != other.wrappedValue { other.wrappedValue = adjusted.other }
            })
    }

    /// The value just changed wins; the other gives way so the week isn't
    /// over-full.
    static func adjust(changed: Int, other: Int) -> (changed: Int, other: Int) {
        let changed = min(max(changed, 0), daysInWeek)
        return (changed, min(max(other, 0), daysInWeek - changed))
    }

    /// Fixes stored values from before the 7-day rule, keeping their proportion.
    static func normalised(strength: Int, cardio: Int) -> (strength: Int, cardio: Int) {
        let s = min(max(strength, 0), daysInWeek)
        let c = min(max(cardio, 0), daysInWeek)
        guard s + c > daysInWeek else { return (s, c) }
        let scaledStrength = Int((Double(s) / Double(s + c) * Double(daysInWeek)).rounded())
        return (scaledStrength, daysInWeek - scaledStrength)
    }
}
