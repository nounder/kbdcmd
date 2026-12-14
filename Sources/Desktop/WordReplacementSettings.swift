import Core
import SwiftUI

struct WordReplacementSettings: View {
  @ObservedObject var store: WordReplacementStore
  let meetingActive: Bool
  let onBack: () -> Void

  private enum Destination {
    case settings
    case rule(WordReplacement)
  }

  @ViewState private var draft = WordReplacement()
  @ViewState private var pendingVariant = ""
  @ViewState private var query = ""
  @ViewState private var sample = ""
  @ViewState private var testUse = SpeechUse.dictation
  @ViewState private var pendingDestination: Destination?
  @ViewState private var confirmingDelete = false
  @ViewState private var saveError: String?
  @FocusState private var variantFocused: Bool
  @Environment(\.colorScheme) private var colorScheme

  private var palette: DesktopWindowPalette { DesktopWindowPalette(colorScheme: colorScheme) }
  private var saved: WordReplacement? { store.rules.first { $0.id == draft.id } }
  private var rule: WordReplacement {
    var rule = draft
    rule.variants.append(pendingVariant)
    return rule.normalized
  }
  private var hasChanges: Bool { rule != (saved ?? WordReplacement(id: draft.id)) }
  private var issue: String? { store.validationMessage(for: rule) }
  private var canSave: Bool { hasChanges && issue == nil }
  private var inlineIssue: String? {
    if let saveError { return saveError }
    if draft.dictation || draft.liveTranscribe, rule.variants.isEmpty || rule.replacement.isEmpty { return nil }
    return issue
  }

  var body: some View {
    VStack(alignment: .leading, spacing: meetingActive ? 7 : 10) {
      header
      HStack(alignment: .top, spacing: 12) {
        ruleList
          .frame(width: 198)
          .background(palette.insetFill, in: RoundedRectangle(cornerRadius: 12))
        editor
          .background(palette.insetFill, in: RoundedRectangle(cornerRadius: 12))
      }
      Text(meetingActive ? "Changes apply to your next meeting."
        : "Matches whole words and phrases in any letter case. Works with every speech model.")
        .font(.caption)
        .foregroundStyle(palette.secondaryText)
        .padding(.leading, WorkspaceDocumentStyle.cardContentInset)
    }
    .padding(.vertical, meetingActive ? 6 : 12)
    .onAppear { select(store.rules.first ?? WordReplacement()) }
    .alert(issue == nil ? "Save your changes?" : "Discard incomplete changes?", isPresented: Binding(
      get: { pendingDestination != nil }, set: { if !$0 { pendingDestination = nil } }
    ), presenting: pendingDestination) { destination in
      if issue == nil {
        Button("Save") { if save() { navigate(to: destination) } }
      }
      Button("Discard", role: .destructive) { navigate(to: destination) }
      Button("Cancel", role: .cancel) {}
    } message: { _ in
      Text(issue ?? "Only saved replacements apply to new recordings.")
    }
    .alert("Delete the rule for “\(saved?.replacement ?? "")”?", isPresented: $confirmingDelete) {
      Button("Delete", role: .destructive) { delete() }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("This removes all its variants. Saved transcripts stay as they are.")
    }
  }

  private var header: some View {
    HStack(spacing: 12) {
      WorkspaceBackButton(title: "Settings", destination: "Settings") { request(.settings) }
      Divider().frame(height: 18)
      Text("Word replacements")
        .font(.title2.weight(.semibold))
        .accessibilityAddTraits(.isHeader)
      Spacer()
      Button {
        request(.rule(WordReplacement()))
      } label: {
        Label("Add replacement", systemImage: "plus")
      }
      .disabled(saved == nil)
    }
    .padding(.horizontal, WorkspaceDocumentStyle.cardContentInset)
  }

  private var ruleList: some View {
    let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
    let results = search.isEmpty ? store.rules : store.rules.filter { rule in
      rule.replacement.localizedStandardContains(search)
        || rule.variants.contains { $0.localizedStandardContains(search) }
    }
    return VStack(spacing: 8) {
      RuleField("Search", text: $query)
        .accessibilityLabel("Search replacements")
      if saved == nil { ruleButton(draft, isNew: true) }
      if results.isEmpty {
        Text(store.rules.isEmpty ? "No saved replacements" : "No matching replacements")
          .font(.subheadline)
          .foregroundStyle(palette.secondaryText)
          .padding(.top, 8)
        if !search.isEmpty {
          Button("Clear search") { query = "" }
            .buttonStyle(.link)
        }
        Spacer()
      } else {
        ScrollViewReader { reader in
          ScrollView {
            LazyVStack(spacing: 2) {
              ForEach(results) { rule in
                ruleButton(rule)
              }
            }
          }
          .onChange(of: draft.id) { reader.scrollTo(draft.id) }
          .onChange(of: store.rules.count) { reader.scrollTo(draft.id) }
        }
      }
    }
    .padding(8)
  }

  private func ruleButton(_ rule: WordReplacement, isNew: Bool = false) -> some View {
    let selected = draft.id == rule.id
    let variants = rule.variants.joined(separator: ", ")
    return Button {
      if selected { variantFocused = true }
      else { request(.rule(rule)) }
    } label: {
      VStack(alignment: .leading, spacing: 3) {
        Text(isNew ? "New rule" : rule.replacement).fontWeight(.semibold)
        if !isNew {
          Text(variants)
            .font(.subheadline)
            .foregroundStyle(selected ? .white : palette.secondaryText)
        }
      }
      .lineLimit(1)
      .foregroundStyle(selected ? Color.white : .primary)
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(8)
      .background(selected ? Color.accentColor : .clear, in: RoundedRectangle(cornerRadius: 7))
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityAddTraits(selected ? .isSelected : [])
    .help(isNew ? "Edit the new rule" : "\(variants) → \(rule.replacement)")
  }

  private var editor: some View {
    VStack(spacing: 8) {
      ScrollView {
        VStack(alignment: .leading, spacing: meetingActive ? 7 : 9) {
          variantField
          VStack(alignment: .leading, spacing: 5) {
            fieldLabel("Replacement")
            RuleField("e.g. GitHub", text: $draft.replacement)
              .accessibilityLabel("Replacement")
              .onSubmit { if canSave { save() } }
          }
          HStack(spacing: 16) {
            Toggle("Dictation", isOn: scope(.dictation))
            Toggle("Live Transcribe", isOn: scope(.liveTranscribe))
          }
          .toggleStyle(.checkbox)
          WorkspaceDivider()
          sentenceTester
        }
        .padding(.horizontal, WorkspaceDocumentStyle.cardContentInset)
        .padding(.top, 10)
      }
      .scrollBounceBehavior(.basedOnSize)
      VStack(alignment: .leading, spacing: 6) {
        if let message = inlineIssue {
          Text(message)
            .font(.caption)
            .foregroundStyle(palette.destructiveText)
            .lineLimit(2)
            .help(message)
        }
        HStack {
          if saved != nil {
            Button("Delete…") { confirmingDelete = true }
              .foregroundStyle(palette.destructiveText)
          }
          Spacer()
          Button("Cancel") { select(saved ?? store.rules.first ?? WordReplacement()) }
            .disabled(!hasChanges && (saved != nil || store.rules.isEmpty))
          Button(saved == nil ? "Add" : "Save") { save() }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut("s", modifiers: .command)
            .disabled(!canSave)
        }
      }
      .padding(.horizontal, WorkspaceDocumentStyle.cardContentInset)
      .padding(.bottom, 10)
    }
  }

  private func fieldLabel(_ title: String) -> some View {
    Text(title).font(.subheadline.weight(.semibold))
  }

  private func scope(_ use: SpeechUse) -> Binding<Bool> {
    Binding(get: { draft.applies(to: use) }, set: { enabled in
      if use == .dictation { draft.dictation = enabled }
      else { draft.liveTranscribe = enabled }
      if enabled { testUse = use }
    })
  }

  private var variantField: some View {
    VStack(alignment: .leading, spacing: 5) {
      fieldLabel("Original variants")
      VariantLayout {
        ForEach(draft.variants, id: \.self) { variant in
          HStack(spacing: 4) {
            Text(variant).lineLimit(1).help(variant)
            Button {
              draft.variants.removeAll { $0 == variant }
              variantFocused = true
            } label: {
              Image(systemName: "xmark").font(.caption2.weight(.bold)).frame(width: 14, height: 18)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Remove \(variant)")
          }
          .font(.subheadline)
          .padding(.horizontal, 6)
          .padding(.vertical, 2)
          .background(Color.accentColor.opacity(0.18), in: RoundedRectangle(cornerRadius: 5))
        }
        TextField(draft.variants.isEmpty ? "e.g. git hub, get hub" : "Add…", text: $pendingVariant)
          .autocorrectionDisabled()
          .accessibilityLabel("Original variants")
          .textFieldStyle(.plain)
          .focused($variantFocused)
          .frame(height: 22)
          .onSubmit { commitVariants() }
          // AppKit sends the physical Backspace key as DEL.
          .onKeyPress(keys: [.delete, "\u{7F}"]) { _ in
            guard pendingVariant.isEmpty, let last = draft.variants.popLast() else { return .ignored }
            pendingVariant = last
            return .handled
          }
          .onChange(of: pendingVariant) {
            if pendingVariant.contains(",") || pendingVariant.contains(where: \.isNewline) { commitVariants() }
          }
          .onChange(of: variantFocused) { if !variantFocused { commitVariants() } }
      }
      .padding(6)
      .modifier(WorkspaceFieldStyle(focused: $variantFocused))
      Text("Separate variants with a comma or press Return.")
        .font(.caption)
        .foregroundStyle(palette.secondaryText)
    }
  }

  private func commitVariants() {
    guard !pendingVariant.isEmpty else { return }
    draft.variants = rule.variants
    pendingVariant = ""
  }

  private var sentenceTester: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack {
        fieldLabel("Try a sentence")
        Spacer()
        Picker("Test this rule with", selection: $testUse) {
          Text("Dictation").tag(SpeechUse.dictation)
          Text("Live Transcribe").tag(SpeechUse.liveTranscribe)
        }
        .labelsHidden()
        .pickerStyle(.segmented)
        .fixedSize()
      }
      RuleField("Type a sentence to test this rule", text: $sample)
        .onSubmit { if canSave { save() } }
      if !sample.isEmpty {
        Text(preview)
          .textSelection(.enabled)
          .fixedSize(horizontal: false, vertical: true)
      }
      if !rule.applies(to: testUse) {
        Text(testUse == .dictation ? "This rule is off for Dictation." : "This rule is off for Live Transcribe.")
          .font(.caption)
          .foregroundStyle(palette.secondaryText)
      }
    }
  }

  private var preview: AttributedString {
    let result = WordReplacements([rule], for: testUse).applying(to: sample)
    var output = AttributedString(result.text)
    for replacement in result.replacementRanges {
      if let range = Range(replacement, in: output) {
        output[range].backgroundColor = Color.accentColor.opacity(0.22)
      }
    }
    return output
  }

  private func request(_ destination: Destination) {
    if hasChanges { pendingDestination = destination }
    else { navigate(to: destination) }
  }

  private func navigate(to destination: Destination) {
    switch destination {
    case .settings: onBack()
    case .rule(let rule):
      if rule.variants.isEmpty { query = "" }
      select(rule)
      variantFocused = true
    }
  }

  private func select(_ rule: WordReplacement) {
    draft = rule
    pendingVariant = ""
    sample = rule.variants.first ?? ""
    testUse = rule.dictation ? .dictation : .liveTranscribe
    saveError = nil
  }

  @discardableResult
  private func save() -> Bool {
    do {
      let updated = rule
      try store.save(updated)
      draft = updated
      pendingVariant = ""
      query = ""
      saveError = nil
      return true
    } catch {
      saveError = error.localizedDescription
      return false
    }
  }

  private func delete() {
    do {
      try store.delete(draft)
      query = ""
      select(store.rules.first ?? WordReplacement())
    } catch {
      saveError = error.localizedDescription
    }
  }
}

private struct RuleField: View {
  let prompt: String
  @Binding var text: String
  @FocusState private var focused: Bool

  init(_ prompt: String, text: Binding<String>) {
    self.prompt = prompt
    _text = text
  }

  var body: some View {
    TextField(prompt, text: $text)
      .autocorrectionDisabled()
      .textFieldStyle(.plain)
      .focused($focused)
      .padding(.horizontal, 9)
      .frame(minHeight: WorkspaceDocumentStyle.sectionHeaderHeight)
      .modifier(WorkspaceFieldStyle(focused: $focused))
  }
}

/// Wrap the chips as needed and let the last subview (the input) fill the rest of its line.
private struct VariantLayout: Layout {
  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let width = proposal.replacingUnspecifiedDimensions().width
    return CGSize(width: width, height: frames(width, subviews).last?.maxY ?? 0)
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    for (view, frame) in zip(subviews, frames(bounds.width, subviews)) {
      view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
        proposal: ProposedViewSize(frame.size))
    }
  }

  private func frames(_ width: CGFloat, _ subviews: Subviews) -> [CGRect] {
    var x: CGFloat = 0
    var y: CGFloat = 0
    var bottom: CGFloat = 0
    return subviews.indices.map { index in
      let input = index == subviews.count - 1
      var size = subviews[index].sizeThatFits(.unspecified)
      size.width = min(width, input ? 65 : size.width)
      if x > 0 && x + size.width > width {
        x = 0
        y = bottom + 4
      }
      if input { size.width = width - x }
      let frame = CGRect(origin: CGPoint(x: x, y: y), size: size)
      x = frame.maxX + 4
      bottom = max(bottom, frame.maxY)
      return frame
    }
  }
}
