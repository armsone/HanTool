import SwiftUI
import AppKit

struct VisitHistoryView: View {
    @ObservedObject var appModel: AppModel
    @ObservedObject var navModel: UnifiedNavigationModel
    @ObservedObject var store: VisitHistoryStore
    @Environment(\.bkPalette) private var palette

    @State private var showingClearConfirmation = false
    @State private var customDaysText: String = ""
    @State private var isSelectionMode: Bool = false
    @State private var selectedItemIDs: Set<UUID> = []
    @State private var hoveredItemID: UUID? = nil

    private let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.timeStyle = .short
        f.dateStyle = .none
        return f
    }()

    private let sectionDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ko_KR")
        f.dateFormat = "yyyy년 M월 d일 EEEE"
        return f
    }()

    private let sectionIDFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    init(
        appModel: AppModel,
        navModel: UnifiedNavigationModel,
        store: VisitHistoryStore
    ) {
        self.appModel = appModel
        self.navModel = navModel
        self.store = store
    }

    private var groupedItems: [(sectionID: String, dateTitle: String, items: [VisitHistoryItem])] {
        let calendar = Calendar.current
        let grouped = Dictionary(grouping: store.items) { item -> Date in
            calendar.startOfDay(for: item.visitDate)
        }
        let sortedDates = grouped.keys.sorted(by: >)
        return sortedDates.map { date in
            let secID = sectionIDFormatter.string(from: date)
            let dateTitle = sectionDateFormatter.string(from: date)
            let sortedItems = grouped[date]!.sorted { $0.visitDate > $1.visitDate }
            return (sectionID: secID, dateTitle: dateTitle, items: sortedItems)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()

            if let errorMsg = store.lastErrorMessage {
                HStack {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.red)
                    Text(errorMsg)
                        .font(.caption)
                        .foregroundColor(.red)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(Color.red.opacity(0.1))
                Divider()
            }

            if store.items.isEmpty {
                VStack(spacing: 12) {
                    Spacer()
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 40))
                        .foregroundColor(.secondary)
                    Text("방문 기록이 없습니다.")
                        .font(.headline)
                        .foregroundColor(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(groupedItems, id: \.sectionID) { group in
                        Section(header: Text(group.dateTitle).font(.headline).padding(.vertical, 4)) {
                            ForEach(group.items) { item in
                                itemRow(item)
                            }
                        }
                    }
                }
                .listStyle(InsetListStyle())
                .scrollContentBackground(.hidden)
            }
        }
        .background(palette.bgColor)
        .onAppear {
            store.refreshExpiry()
            syncCustomDaysField()
        }
        .confirmationDialog(
            "방문 기록을 모두 삭제하시겠습니까?",
            isPresented: $showingClearConfirmation,
            titleVisibility: .visible
        ) {
            Button("전체 기록 삭제", role: .destructive) {
                store.clearAllHistory()
            }
            Button("취소", role: .cancel) {}
        } message: {
            Text("삭제된 방문 기록은 복구할 수 없습니다.")
        }
    }

    private var headerBar: some View {
        HStack(spacing: 12) {
            Text("방문 기록")
                .font(.title2)
                .fontWeight(.bold)

            Spacer()

            if isSelectionMode {
                Button("선택 완료") {
                    exitSelectionMode()
                }
                .buttonStyle(.borderedProminent)

                Button(role: .destructive) {
                    deleteSelected()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "trash")
                        Text("선택 삭제 (\(selectedItemIDs.count))")
                    }
                }
                .buttonStyle(.bordered)
                .disabled(selectedItemIDs.isEmpty)
            } else {
                retentionControl

                Button {
                    isSelectionMode = true
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "checkmark.circle")
                        Text("선택")
                    }
                }
                .buttonStyle(.bordered)
                .disabled(store.items.isEmpty)

                Button(role: .destructive) {
                    showingClearConfirmation = true
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "trash")
                        Text("전체 삭제")
                    }
                }
                .buttonStyle(.bordered)
                .disabled(store.items.isEmpty)
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 44)
        .background(palette.cardColor)
    }

    private func exitSelectionMode() {
        isSelectionMode = false
        selectedItemIDs.removeAll()
    }

    private func deleteSelected() {
        guard !selectedItemIDs.isEmpty else { return }
        store.deleteItems(withIDs: selectedItemIDs)
        selectedItemIDs.removeAll()
        if store.items.isEmpty {
            isSelectionMode = false
        }
    }

    private var retentionControl: some View {
        HStack(spacing: 6) {
            Picker("보관 기간", selection: Binding<Int?>(
                get: {
                    switch store.retention {
                    case .indefinite:
                        return nil
                    case .days(let d):
                        if [7, 30, 90].contains(d) {
                            return d
                        } else {
                            return -1 // custom
                        }
                    }
                },
                set: { newValue in
                    if let val = newValue {
                        if val > 0 {
                            store.setRetention(.days(val))
                            customDaysText = ""
                        }
                    } else {
                        store.setRetention(.indefinite)
                        customDaysText = ""
                    }
                }
            )) {
                Text("제한 없음 (기본값)").tag(nil as Int?)
                Text("7일").tag(Optional(7))
                Text("30일").tag(Optional(30))
                Text("90일").tag(Optional(90))
                if case .days(let d) = store.retention, ![7, 30, 90].contains(d) {
                    Text("직접 지정 (\(d)일)").tag(Optional(-1))
                }
            }
            .pickerStyle(MenuPickerStyle())
            .frame(width: 150)

            HStack(spacing: 4) {
                TextField("일수", text: $customDaysText)
                    .textFieldStyle(RoundedBorderTextFieldStyle())
                    .frame(width: 50)

                Button("적용") {
                    applyCustomDays()
                }
                .buttonStyle(.bordered)
                .disabled((Int(customDaysText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0) <= 0)
            }
        }
    }

    private func applyCustomDays() {
        let trimmed = customDaysText.trimmingCharacters(in: .whitespacesAndNewlines)
        if let days = Int(trimmed), days > 0 {
            store.setRetention(.days(days))
        }
    }

    private func syncCustomDaysField() {
        if case .days(let d) = store.retention, ![7, 30, 90].contains(d) {
            customDaysText = "\(d)"
        }
    }

    @ViewBuilder
    private func itemRow(_ item: VisitHistoryItem) -> some View {
        HStack(spacing: 12) {
            if isSelectionMode {
                Button {
                    toggleSelection(item.id)
                } label: {
                    Image(systemName: selectedItemIDs.contains(item.id) ? "checkmark.square.fill" : "square")
                        .foregroundColor(selectedItemIDs.contains(item.id) ? .accentColor : .secondary)
                        .imageScale(.medium)
                }
                .buttonStyle(.plain)
            }

            Text(timeFormatter.string(from: item.visitDate))
                .font(.caption)
                .foregroundColor(.secondary)
                .frame(width: 58, alignment: .leading)

            Text(item.urlString)
                .font(.body)
                .foregroundColor(item.isRedacted ? .secondary : .primary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(hoveredItemID == item.id ? Color.secondary.opacity(0.12) : Color.clear)
        )
        .contentShape(Rectangle())
        .contextMenu {
            Button("주소 복사") {
                copyURLToClipboard(item.urlString)
            }
            Button(role: .destructive) {
                deleteSingleItem(item)
            } label: {
                Text("이 기록 삭제")
            }
        }
        .onHover { isHovered in
            if isHovered {
                hoveredItemID = item.id
            } else if hoveredItemID == item.id {
                hoveredItemID = nil
            }
        }
        .onTapGesture {
            if isSelectionMode {
                toggleSelection(item.id)
            } else {
                reopenVisit(item)
            }
        }
    }

    private func toggleSelection(_ id: UUID) {
        if selectedItemIDs.contains(id) {
            selectedItemIDs.remove(id)
        } else {
            selectedItemIDs.insert(id)
        }
    }

    private func deleteSingleItem(_ item: VisitHistoryItem) {
        store.deleteItems(withIDs: [item.id])
        guard !store.items.contains(where: { $0.id == item.id }) else { return }
        selectedItemIDs.remove(item.id)
        if store.items.isEmpty {
            isSelectionMode = false
        }
    }

    private func reopenVisit(_ item: VisitHistoryItem) {
        guard !item.isRedacted else { return }
        navModel.navigateTo(
            destination: .browser,
            appModel: appModel,
            selectTool: { _ in },
            clearTool: {}
        )
        appModel.openExternalURLs([item.urlString])
    }

    private func copyURLToClipboard(_ urlString: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        _ = pasteboard.setString(urlString, forType: .string)
    }
}
